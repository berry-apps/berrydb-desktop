import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// What the sign-ins to the servers of one route tell each other.
struct SSHRouteSignIn {
    /// Whether a server has asked the person something.
    var hasAsked = false
    /// The servers that let the person in without the key, or not at all,
    /// as in `SSHHop.address`.
    var refusedKeys: Set<String> = []
}

/// Ends the wait for the signature of an agent. The thread that waits and the
/// sign-in both hold it, so neither closes a descriptor the other still uses.
final class SSHSignatureWait: Sendable {
    /// Becomes readable with `end()`. It is -1, which `poll` ignores, where
    /// no pipe could be made: the wait then ends with its time limit.
    let descriptor: Int32
    private let writeEnd: Int32

    init() {
        let pipe = try? Spawn.pipe()
        descriptor = pipe?.read ?? -1
        writeEnd = pipe?.write ?? -1
    }

    func end() {
        var byte: UInt8 = 0
        _ = write(writeEnd, &byte, 1)
    }

    deinit {
        guard descriptor >= 0 else { return }
        close(descriptor)
        close(writeEnd)
    }
}

/// The methods a server names after a request (RFC 4252, section 5.1).
struct SSHServerMethods: OptionSet, Sendable {
    let rawValue: Int
    static let key = SSHServerMethods(rawValue: 1)
    static let password = SSHServerMethods(rawValue: 2)
    static let questions = SSHServerMethods(rawValue: 4)
}

/// In which order one server is signed in to: the key, the saved password,
/// then its questions. ssh puts the questions before the password
/// (ssh_config(5), PreferredAuthentications), and sends only a password that
/// the person types. Here what is saved is used before anybody is asked.
/// Each saved credential is sent once, because some servers lock an account
/// after a few wrong ones.
struct SSHSignInOrder {
    enum Step: Equatable {
        /// The request "none", which only has the server name its methods.
        case list
        case key, password, questions
        /// A password the person is asked for while the server waits.
        case typedPassword
    }

    let server: String
    let hasKey: Bool
    let hasPassword: Bool
    /// `SSHConfig.isUsualKey`: the password follows a key nobody named.
    let isUsualKey: Bool
    /// Whether somebody is there to answer the server.
    let canAsk: Bool
    /// What the server refused since the person was asked last.
    private(set) var refusals: [SSHServerQuestion.Refusal] = []
    private var tried: [Step] = []
    private var refusedMethod: SSHSignInRefused.Method?
    private var keyWasRefused = false
    /// Whether the person answered something in the last try with questions.
    private var wasAnswered = false
    /// Whether the server sent a text or a question in that try, such as the
    /// request to approve the sign-in on a phone.
    private var hasShown = false
    /// The credential after which the server wanted another step.
    private var accepted: SSHQuestionError.Credential?
    /// The server lists questions and has none, as sshd does without PAM.
    private var hasNoQuestions = false

    init(server: String, hasKey: Bool, hasPassword: Bool, isUsualKey: Bool = false, canAsk: Bool) {
        self.server = server
        self.hasKey = hasKey
        self.hasPassword = hasPassword
        self.isUsualKey = isUsualKey
        self.canAsk = canAsk
    }

    /// A server that allows two tries ends the connection in place of the
    /// second refusal.
    var isPasswordAfterRefusedKey: Bool { keyWasRefused && tried.last == .password }
    /// Unlike `keyWasRefused`, also set by a server that takes no keys.
    private(set) var wentOnWithoutKey = false

    mutating func personAnswered() { wasAnswered = true }
    mutating func serverShowed() { hasShown = true }

    /// The step after the server's reply to the last one. `listed` counts
    /// from the second call on: before that the server has named nothing.
    /// `acceptedPart`: the last step was right and is not enough.
    /// `hasAsked`: the person has already answered something for this route,
    /// such as a code that counts once, so it does not start anew for a
    /// password.
    mutating func next(_ listed: SSHServerMethods, acceptedPart: Bool, hasAsked: Bool = false) throws -> Step {
        guard let last = tried.last else {
            let first: Step = hasPassword ? .password : .list
            return take(hasKey ? .key : first)
        }
        if last == .questions || last == .typedPassword { refusals = [] }
        if acceptedPart { noteAcceptance(of: last) } else { noteRefusal(of: last, listed) }
        if listed.contains(.password), hasPassword, !tried.contains(.password) { return take(.password) }
        let asksPasswordFirst = last == .list && listed.contains(.password)
        if listed.contains(.questions), canAsk, !hasNoQuestions, !asksPasswordFirst { return take(.questions) }
        // Before anything was asked the password is asked for between two
        // connections, with what `SSHSecretNeeded` knows about a saved one.
        let mayTakePassword = acceptedPart || !hasKey || hasPassword || isUsualKey || last == .typedPassword
        if listed.contains(.password), canAsk, hasAsked, mayTakePassword { return take(.typedPassword) }
        throw reason(listed, acceptedPart: acceptedPart, last: last)
    }

    private mutating func take(_ step: Step) -> Step {
        tried.append(step)
        wasAnswered = false
        hasShown = false
        return step
    }

    /// What was refused before no longer keeps the person out.
    private mutating func noteAcceptance(of step: Step) {
        refusedMethod = nil
        switch step {
        case .key: accepted = .key
        case .password, .typedPassword: accepted = .password
        case .questions, .list: break
        }
    }

    /// The first credential is sent before the server has named its methods,
    /// so it can turn out to be of one that the server does not have.
    private mutating func noteRefusal(of step: Step, _ listed: SSHServerMethods) {
        switch step {
        case .key:
            refusedMethod = .publicKey
            wentOnWithoutKey = true
            keyWasRefused = listed.contains(.key)
            if keyWasRefused { refusals.append(.key) }
        case .password, .typedPassword:
            refusedMethod = .password
            if listed.contains(.password) {
                refusals.append(.password)
            } else if listed.contains(.questions) {
                refusals.append(.passwordNotTaken)
            }
        case .questions where wasAnswered: refusals.append(.answers)
        // Asking again by itself would, for example, send another request to
        // the person's phone.
        case .questions: hasNoQuestions = true
        case .list: break
        }
    }

    private func reason(_ listed: SSHServerMethods, acceptedPart: Bool, last: Step) -> any Error {
        let takesPassword = listed.contains(.password)
        if acceptedPart || last == .list || refusals.contains(.passwordNotTaken) {
            if takesPassword, !hasPassword { return SSHSecretNeeded.missingPassword(server: server) }
            if listed.contains(.questions), !canAsk { return SSHQuestionError(.nobodyThere, server: server) }
        }
        if acceptedPart {
            return DriverError.connectionFailed(
                "SSH: the server accepted the sign-in so far and wants another method, which this connection does "
                    + "not have")
        }
        if last == .questions, refusals.contains(.answers) { return SSHQuestionError(.refused, server: server) }
        if last == .questions, refusedMethod == nil {
            if accepted != nil || hasShown { return SSHQuestionError(.notConfirmed(after: accepted), server: server) }
            return DriverError.connectionFailed(
                "SSH: the server refused the sign-in without asking anything, and this connection has no password or "
                    + "private key for it")
        }
        let method = refusedMethod ?? .password
        return SSHSignInRefused(
            method: method, methodWasOffered: method == .password ? takesPassword : listed.contains(.key),
            passwordWasOffered: takesPassword, keyWasRefusedToo: keyWasRefused && method == .password)
    }
}

/// Signs in to one server over one connection: says what to send next, puts
/// what the server asks to the person, and keeps the time limit of the
/// sign-in from running meanwhile.
///
/// `@unchecked Sendable`: used on the connection's event loop only.
final class SSHServerSignIn: @unchecked Sendable {
    /// How long a server may take after a message before the message is
    /// shown. Most send one that nobody has to act on and go on at once; one
    /// that waits for an approval behind a link does not.
    static let noticeDelay = TimeAmount.seconds(3)

    private let server: String
    private let ask: SSHServerAsker?
    private var order: SSHSignInOrder
    private var banner = ""
    private var hasNewBanner = false
    private var notice: Scheduled<Void>?
    /// The question the person has not answered, or not yet seen.
    private var open: UUID?
    private var asking: Task<Void, Never>?
    private let route: NIOLockedValueBox<SSHRouteSignIn>
    /// Whether this server has asked something.
    private var hasAsked = false
    private var signature: SSHSignatureWait?
    /// The key whose agent does not sign at once, so it may be asking the
    /// person to agree.
    private var waitingKey: SSHAgentKey?
    /// Called when the password asked for is no longer needed.
    private var giveUpPassword: (@Sendable () -> Void)?
    private var loop: (any EventLoop)?
    private var startLimit: (() -> Void)?
    private var stopLimit: (() -> Void)?
    private var fail: ((any Error) -> Void)?
    /// Called when the server has let the person in, or the sign-in failed.
    var onEnd: (() -> Void)?

    /// `route` belongs to one sign-in to all servers of a route.
    init(_ hop: SSHHop, route: NIOLockedValueBox<SSHRouteSignIn> = NIOLockedValueBox(SSHRouteSignIn())) {
        self.route = route
        server = hop.address
        ask = hop.ask
        order = SSHSignInOrder(
            server: server, hasKey: hop.credential.isKey, hasPassword: hop.passwordToSend != nil,
            isUsualKey: hop.isUsualKey, canAsk: hop.ask != nil)
    }

    /// `stopLimit` ends the time limit: once a person is needed, only they and
    /// the server know how long it takes. `startLimit` starts it anew, which
    /// only follows an agent that has signed. `fail` ends the sign-in.
    func begin(
        on loop: any EventLoop, startLimit: @escaping () -> Void, stopLimit: @escaping () -> Void,
        fail: @escaping (any Error) -> Void
    ) {
        (self.loop, self.startLimit, self.stopLimit, self.fail) = (loop, startLimit, stopLimit, fail)
    }

    func end() {
        withdraw()
        signature?.end()
        (signature, waitingKey) = (nil, nil)
        (loop, startLimit, stopLimit, fail) = (nil, nil, nil, nil)
        onEnd?()
        onEnd = nil
    }

    /// The error to report for `error`, with which the connection ended.
    func reason(for error: any Error) -> any Error {
        guard error is SignInConnectionClosed || error is IOError else { return error }
        if let waitingKey { return waitingKey.error(for: .noAnswer) }
        if hasAsked { return SSHQuestionError(.closedByServer, server: server) }
        guard order.isPasswordAfterRefusedKey else { return error }
        // Not one that passes by itself: a wrong password is not sent again
        // and again.
        return DriverError.connectionFailed(
            "SSH: the server did not accept the private key and closed the connection after the password")
    }

    func next(_ listed: SSHServerMethods, acceptedPart: Bool) throws -> SSHSignInOrder.Step {
        withdraw()
        let hasAsked = route.withLockedValue { $0.hasAsked }
        defer {
            if order.wentOnWithoutKey { route.withLockedValue { _ = $0.refusedKeys.insert(server) } }
        }
        return try order.next(listed, acceptedPart: acceptedPart, hasAsked: hasAsked)
    }

    /// The signature blob of `identity` over `data`. `answer` is called once,
    /// on any thread. An agent can wait for the person for minutes, so the
    /// signature is made on a thread of its own, not on the event loop.
    func sign(
        _ data: [UInt8], with identity: SSHIdentity,
        answer: @escaping @Sendable (Result<[UInt8], any Error>) -> Void
    ) {
        guard let loop else { return answer(.failure(CancellationError())) }
        let wait = SSHSignatureWait()
        signature = wait
        let thread = Thread { [self] in
            let result = Result<[UInt8], any Error> {
                try identity.ownSignature(of: data, interrupt: wait.descriptor) {
                    loop.execute { self.agentWaits(wait, identity) }
                }
            }
            loop.execute { self.hasSigned(wait) }
            answer(result)
        }
        thread.name = "berrydb-ssh-signature"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func agentWaits(_ wait: SSHSignatureWait, _ identity: SSHIdentity) {
        guard signature === wait, case .agent(let key) = identity.signer else { return }
        waitingKey = key
        stopLimit?()
    }

    private func hasSigned(_ wait: SSHSignatureWait) {
        guard signature === wait else { return }
        signature = nil
        guard waitingKey != nil else { return }
        waitingKey = nil
        if !hasAsked { startLimit?() }
    }

    /// The server has gone on, so nobody has to answer or read any more.
    private func withdraw() {
        notice?.cancel()
        notice = nil
        if open != nil { asking?.cancel() }
        open = nil
        // SwiftNIO SSH must not be called from within its own call.
        if let giveUpPassword { loop?.execute(giveUpPassword) }
        giveUpPassword = nil
    }

    /// Asks for the password of the account. `answer` is called once, on the
    /// event loop: with nil when the sign-in has ended before.
    func askPassword(_ answer: @escaping @Sendable (String?) -> Void) {
        giveUpPassword = { answer(nil) }
        put(question(prompts: [.init(text: "", echoes: false)], kind: .password)) { [self] answers in
            giveUpPassword = nil
            answer(answers.first ?? "")
        }
    }

    /// The message a server may send at any time during the sign-in.
    func received(banner text: String) {
        add(text)
        hasNewBanner = true
        guard ask != nil, open == nil, notice == nil else { return }
        notice = loop?.scheduleTask(in: Self.noticeDelay) { [self] in
            notice = nil
            put(question(kind: .message)) { _ in }
        }
    }

    private func add(_ text: String) {
        banner += banner.isEmpty ? text : "\n" + text
        // One more than is shown, so that the cut is marked.
        let kept = banner.unicodeScalars.suffix(SSHServerQuestion.longestBanner + 1)
        banner = String(String.UnicodeScalarView(kept))
    }

    /// `answer` is called on the event loop, and not for a question without
    /// prompts, which needs no answer.
    func received(
        name: String, instruction: String, prompts: [SSHServerQuestion.Prompt],
        answer: @escaping @Sendable ([String]) -> Void
    ) {
        withdraw()
        guard prompts.count <= SSHServerQuestion.mostPrompts else {
            return failLater(DriverError.connectionFailed(
                "SSH: the server asks \(prompts.count) questions at once, more than BerryDB shows"))
        }
        let hasText = [name, instruction].contains { !$0.allSatisfy(\.isWhitespace) }
        guard !prompts.isEmpty || hasText || hasNewBanner else { return }
        order.serverShowed()
        put(question(name: name, instruction: instruction, prompts: prompts), answer: answer)
        // The next question can follow at once, and shows this text too.
        if prompts.isEmpty, hasText { add(name + "\n" + instruction) }
    }

    private func question(
        name: String = "", instruction: String = "", prompts: [SSHServerQuestion.Prompt] = [],
        kind: SSHServerQuestion.Kind = .questions
    ) -> SSHServerQuestion {
        hasNewBanner = false
        return SSHServerQuestion(
            server: server, name: name, instruction: instruction, banner: banner, prompts: prompts,
            refusals: order.refusals, kind: kind)
    }

    private func put(_ question: SSHServerQuestion, answer: @escaping @Sendable ([String]) -> Void) {
        guard let loop, let ask else { return failLater(SSHQuestionError(.nobodyThere, server: server)) }
        hasAsked = true
        route.withLockedValue { $0.hasAsked = true }
        stopLimit?()
        open = question.id
        // In order: a text without prompts is shown before what follows it.
        let before = asking
        asking = Task { [self] in
            await before?.value
            let result: Result<[String], any Error>
            do {
                result = .success(try await ask(question))
            } catch {
                result = .failure(error)
            }
            loop.execute { self.finish(question, with: result, answer: answer) }
        }
    }

    private func finish(
        _ question: SSHServerQuestion, with result: Result<[String], any Error>,
        answer: @Sendable ([String]) -> Void
    ) {
        // The server has gone on, or the connection is gone.
        guard open == question.id else { return }
        open = nil
        switch result {
        case .success(let answers):
            guard !question.prompts.isEmpty else { return }
            order.personAnswered()
            answer(answers)
        case .failure(let error):
            fail?(error)
        }
    }

    /// SwiftNIO SSH must not be called from within its own call.
    private func failLater(_ error: any Error) {
        loop?.execute { self.fail?(error) }
    }
}
